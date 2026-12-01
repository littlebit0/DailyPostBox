import { rootCertificates } from "node:tls";
import { createHash, webcrypto } from "node:crypto";
import * as openpgp from "openpgp";
import * as asn1js from "asn1js";
import * as pkijs from "pkijs";
import type { SignatureCheck } from "../domain/types.js";
import { decodeTransferEncoding } from "./attachments.js";

pkijs.setEngine("node", new pkijs.CryptoEngine({ name: "node", crypto: webcrypto as unknown as Crypto }));

interface MimePart {
  headers: Map<string, string>;
  body: Buffer;
}

// Header names lower-cased, folded lines joined.
function parseHeaders(block: string): Map<string, string> {
  const headers = new Map<string, string>();
  for (const line of block.replace(/\r?\n[ \t]+/g, " ").split(/\r?\n/)) {
    const colon = line.indexOf(":");
    if (colon > 0) headers.set(line.slice(0, colon).trim().toLowerCase(), line.slice(colon + 1).trim());
  }
  return headers;
}

function splitPart(raw: Buffer): MimePart {
  const text = raw.toString("latin1");
  const end = text.search(/\r?\n\r?\n/);
  if (end < 0) return { headers: parseHeaders(text), body: Buffer.alloc(0) };
  const gap = /\r?\n\r?\n/.exec(text.slice(end))![0].length;
  return { headers: parseHeaders(text.slice(0, end)), body: raw.subarray(end + gap) };
}

function param(value: string | undefined, name: string): string | undefined {
  const match = new RegExp(`(?:^|;)\\s*${name}\\s*=\\s*(?:"([^"]*)"|([^;\\s]+))`, "i").exec(value ?? "");
  return match ? (match[1] ?? match[2]) : undefined;
}

/**
 * The two parts of a top-level multipart/signed message (RFC 1847): the
 * signed part exactly as sent, and the signature part.
 */
export function splitSignedMessage(
  raw: Buffer
): { headers: Map<string, string>; signed: Buffer; signature: MimePart; partCount: number } | null {
  const top = splitPart(raw);
  const type = top.headers.get("content-type");
  if (!/^multipart\/signed/i.test(type ?? "")) return null;
  const boundary = param(type, "boundary");
  if (!boundary) return null;
  const body = top.body.toString("latin1");
  // RFC 2046: a delimiter is a whole line, `--boundary` or `--boundary--` plus
  // optional trailing blanks. A prefix match would let `--boundary--x` end
  // the parse early and hide a part that mail readers still show.
  const escaped = boundary.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const line = new RegExp(`(?:^|\\r?\\n)--${escaped}(--)?[ \\t]*(?=\\r?\\n|$)`, "g");
  const marks: Array<{ start: number; end: number; close: boolean }> = [];
  for (let match = line.exec(body); match; match = line.exec(body)) {
    marks.push({ start: match.index, end: match.index + match[0].length, close: match[1] !== undefined });
    if (match[1] !== undefined) break;
  }
  // Without the closing delimiter the message is cut off or forged.
  if (!marks.at(-1)?.close) return null;
  const parts: Buffer[] = [];
  for (let i = 0; i + 1 < marks.length; i += 1) {
    const breakAfter = /^\r?\n/.exec(body.slice(marks[i].end))?.[0].length ?? 0;
    // The line break before a delimiter belongs to the delimiter, so the
    // next mark (which starts with it) ends this part.
    parts.push(top.body.subarray(marks[i].end + breakAfter, marks[i + 1].start));
  }
  if (parts.length < 2) return null;
  return { headers: top.headers, signed: parts[0], signature: splitPart(parts[1]), partCount: parts.length };
}

// base64 and quoted-printable, as for attachments.
function decodeBody(part: MimePart): Buffer {
  const encoding = part.headers.get("content-transfer-encoding")?.trim().toLowerCase();
  return decodeTransferEncoding(part.body, encoding);
}

const addressOf = (from: string) =>
  (/<([^>]+)>/.exec(from)?.[1] ?? from).trim().toLowerCase();

/**
 * Checks the signature of a signed message. OpenPGP keys come only from the
 * message's own Autocrypt header (no key server lookups), so a good OpenPGP
 * signature proves the mail was not changed, not who owns the key. S/MIME
 * certificates must chain to [trustedRoots] (the system roots by default).
 * Null when the message is not a multipart/signed message.
 */
export async function verifySignedMessage(
  raw: Buffer,
  from: string,
  options: { trustedRoots?: readonly string[]; now?: Date } = {}
): Promise<SignatureCheck | null> {
  const split = splitSignedMessage(raw);
  if (!split) return null;
  const protocol = param(split.headers.get("content-type"), "protocol")?.toLowerCase();
  const sender = addressOf(from);
  // RFC 1847: exactly the signed part and the signature. An extra part would
  // be displayed as signed without being covered by the signature.
  if (split.partCount !== 2) return { status: "invalid" };
  // The second part must really be the signature: any other type (say
  // text/html) would be shown as a body under "signature verified".
  const signatureType = split.signature.headers.get("content-type")?.split(";")[0].trim().toLowerCase();
  if (protocol && signatureType !== protocol) return { status: "invalid" };
  try {
    if (protocol === "application/pgp-signature") return await verifyOpenPgp(split, sender, options.now);
    if (protocol === "application/pkcs7-signature" || protocol === "application/x-pkcs7-signature") {
      return await verifyDetachedSmime(split.signed, decodeBody(split.signature), sender, options);
    }
    return { status: "unsupported" };
  } catch {
    // A signature that cannot even be parsed does not vouch for anything.
    return { status: "invalid" };
  }
}

async function verifyOpenPgp(
  split: NonNullable<ReturnType<typeof splitSignedMessage>>,
  sender: string,
  now = new Date()
): Promise<SignatureCheck> {
  const autocrypt = split.headers.get("autocrypt");
  const addr = param(autocrypt, "addr")?.toLowerCase();
  // Attributes are ";"-separated in any order (base64 has no ";").
  const keydata = (autocrypt ?? "")
    .split(";")
    .map((item) => item.trim())
    .find((item) => /^keydata\s*=/i.test(item))
    ?.replace(/^keydata\s*=\s*/i, "");
  if (!autocrypt || !keydata || addr !== sender) return { status: "unknown_signer" };
  const key = await openpgp.readKey({ binaryKey: Buffer.from(keydata.replace(/\s+/g, ""), "base64") });
  // The armored text may itself be sent base64-encoded.
  const signature = await openpgp.readSignature({ armoredSignature: decodeBody(split.signature).toString("utf8") });
  const message = await openpgp.createMessage({ binary: split.signed });
  // OpenPGP.js finds the issuing key among the primary key and its signing
  // subkeys, and checks the subkey binding (with its back-signature),
  // revocations and expiry as of the signing time.
  const result = await openpgp.verify({ message, signature, verificationKeys: key, date: now });
  const first = result.signatures[0];
  if (!first) return { status: "invalid" };
  const signing = key.getKeys(first.keyID)[0];
  try {
    await first.verified;
  } catch (error) {
    // OpenPGP.js reports these only after the signature itself checked out:
    // the signature expired, or the key or subkey had already expired when it signed.
    if (!/Signature is expired|(Primary key|Subkey) is expired/.test(String((error as Error)?.message))) {
      return { status: "invalid" };
    }
    const created = signature.packets[0]?.created;
    if (!signing || !created) return { status: "invalid" };
    // Revoked (checked before expiry) stays invalid.
    const nowError = await key.getSigningKey(first.keyID, now).then(() => "", (reason: Error) => String(reason?.message));
    if (/revoked/i.test(nowError)) return { status: "invalid" };
    // Otherwise it must have been a valid signing key (binding, back-signature)
    // while in force: at the signing time, or just before it expired.
    const ends = [
      await key.getExpirationTime(),
      signing !== key ? await (signing as openpgp.Subkey).getExpirationTime() : null
    ].filter((end): end is Date => end instanceof Date);
    const inForce = new Date(Math.min(created.getTime(), ...ends.map((end) => end.getTime() - 1000)));
    try {
      await key.getSigningKey(first.keyID, inForce);
    } catch {
      return { status: "invalid" };
    }
    return { status: "expired", signer: sender };
  }
  // Expired since then, like an S/MIME certificate expired now.
  const expiries = [
    await key.getExpirationTime(),
    signing && signing !== key ? await (signing as openpgp.Subkey).getExpirationTime() : null
  ];
  if (expiries.some((expiry) => expiry instanceof Date && expiry < now)) return { status: "expired", signer: sender };
  return { status: "verified", signer: sender, keySource: "autocrypt", signerKey: key.getFingerprint().toLowerCase() };
}

function certificateEmails(certificate: pkijs.Certificate): string[] {
  const emails: string[] = [];
  for (const attribute of certificate.subject.typesAndValues) {
    // emailAddress (PKCS #9) in the subject name.
    if (attribute.type === "1.2.840.113549.1.9.1") emails.push(String(attribute.value.valueBlock.value));
  }
  const san = certificate.extensions?.find((extension) => extension.extnID === "2.5.29.17");
  const names = (san?.parsedValue as pkijs.AltName | undefined)?.altNames ?? [];
  for (const name of names) if (name.type === 1) emails.push(String(name.value));
  return emails.map((email) => email.toLowerCase());
}

// RFC 8550 §§4.4.2-4.4.4: when present, Key Usage must allow signing and
// Extended Key Usage must include emailProtection (or any purpose).
function allowsEmailSigning(certificate: pkijs.Certificate): boolean {
  const keyUsage = certificate.extensions?.find((extension) => extension.extnID === "2.5.29.15");
  if (keyUsage) {
    const bits = new Uint8Array((keyUsage.parsedValue as { valueBlock: { valueHexView: Uint8Array } }).valueBlock.valueHexView);
    // digitalSignature (0x80) or nonRepudiation (0x40) in the first byte.
    if (((bits[0] ?? 0) & 0xc0) === 0) return false;
  }
  const extendedUsage = certificate.extensions?.find((extension) => extension.extnID === "2.5.29.37");
  if (extendedUsage) {
    const purposes = (extendedUsage.parsedValue as pkijs.ExtKeyUsage).keyPurposes;
    if (!purposes.includes("1.3.6.1.5.5.7.3.4") && !purposes.includes("2.5.29.37.0")) return false;
  }
  return true;
}

const pemToCertificate = (pem: string) =>
  pkijs.Certificate.fromBER(new Uint8Array(Buffer.from(pem.replace(/-----[^-]+-----|\s+/g, ""), "base64")));

// One CMS SignedData; bytes after the structure are not covered by the signature.
function parseSignedData(der: Buffer): pkijs.SignedData | null {
  const parsed = asn1js.fromBER(new Uint8Array(der));
  if (parsed.offset === -1 || parsed.offset !== der.byteLength) return null;
  const info = new pkijs.ContentInfo({ schema: parsed.result });
  if (info.contentType !== pkijs.ContentInfo.SIGNED_DATA) return null;
  return new pkijs.SignedData({ schema: info.content });
}

// The signer's own claim of when it signed (CMS signingTime attribute).
function signingTimeOf(signedData: pkijs.SignedData): Date | undefined {
  const attribute = signedData.signerInfos[0]?.signedAttrs?.attributes.find(
    (item) => item.type === "1.2.840.113549.1.9.5"
  );
  const value = attribute?.values[0] as { toDate?: () => Date } | undefined;
  return value?.toDate?.();
}

/**
 * The content of an opaque S/MIME signed message (RFC 8551 §3.5.2:
 * application/pkcs7-mime; smime-type=signed-data) with its parsed CMS.
 * Null when the message is not one; `content` is null when the CMS cannot
 * be read.
 */
export function openOpaqueSigned(raw: Buffer): { signedData: pkijs.SignedData | null; content: Buffer | null } | null {
  const top = splitPart(raw);
  const type = top.headers.get("content-type");
  if (!/^application\/(x-)?pkcs7-mime\b/i.test(type ?? "")) return null;
  if (param(type, "smime-type")?.toLowerCase() !== "signed-data") return null;
  try {
    const signedData = parseSignedData(decodeBody(top));
    const eContent = signedData?.encapContentInfo.eContent;
    // The same bytes PKI.js verifies (getValue joins a constructed string).
    if (!signedData || !(eContent instanceof asn1js.OctetString)) return { signedData: null, content: null };
    return { signedData, content: Buffer.from(eContent.getValue()) };
  } catch {
    return { signedData: null, content: null };
  }
}

/**
 * Checks an opaque S/MIME signed message with the same certificate, sender
 * and trusted-root rules as a multipart/signed one, and returns the signed
 * content (a MIME entity) whatever the result. Null when the message is not
 * an opaque signed message.
 */
export async function verifyOpaqueSignedMessage(
  raw: Buffer,
  from: string,
  options: { trustedRoots?: readonly string[]; now?: Date } = {}
): Promise<{ check: SignatureCheck; content: Buffer | null } | null> {
  const opened = openOpaqueSigned(raw);
  if (!opened) return null;
  if (!opened.signedData || !opened.content) return { check: { status: "invalid" }, content: opened.content };
  try {
    const check = await verifySmime(opened.signedData, opened.content, addressOf(from), options);
    return { check, content: opened.content };
  } catch {
    return { check: { status: "invalid" }, content: opened.content };
  }
}

async function verifyDetachedSmime(
  signed: Buffer,
  der: Buffer,
  sender: string,
  options: { trustedRoots?: readonly string[]; now?: Date }
): Promise<SignatureCheck> {
  const signedData = parseSignedData(der);
  if (!signedData) return { status: "invalid" };
  // Detached signature only: with embedded content, PKI.js verifies that
  // content instead of the displayed part.
  if (signedData.encapContentInfo.eContent) return { status: "invalid" };
  return verifySmime(signedData, signed, sender, options);
}

async function verifySmime(
  signedData: pkijs.SignedData,
  signed: Buffer,
  sender: string,
  options: { trustedRoots?: readonly string[]; now?: Date }
): Promise<SignatureCheck> {
  const now = options.now ?? new Date();
  const data = new Uint8Array(signed).buffer;
  // No chainDate: signature only. With one: also the chain to a trusted root at that time.
  const verify = (chainDate?: Date) =>
    signedData.verify({
      signer: 0,
      data,
      checkChain: chainDate !== undefined,
      checkDate: chainDate ?? now,
      trustedCerts: chainDate ? (options.trustedRoots ?? rootCertificates).map(pemToCertificate) : [],
      extendedMode: true
    }).catch((error: unknown) => error as pkijs.SignedDataVerifyResult);

  const plain = await verify();
  if (!plain.signatureVerified) return { status: "invalid" };
  const certificate = plain.signerCertificate;
  if (!certificate || !certificateEmails(certificate).includes(sender)) {
    return { status: "mismatch", signer: certificate ? certificateEmails(certificate)[0] : undefined };
  }
  // Expired now, or already expired when (the signer says) it signed. The
  // chain is then checked at signing time so an otherwise trusted signer
  // reads "expired" rather than "untrusted". Revocation (CRL/OCSP) is not checked.
  const notAfter = certificate.notAfter.value;
  const signingTime = signingTimeOf(signedData);
  const expired = notAfter < now || (signingTime !== undefined && notAfter < signingTime);
  const chainDate = !expired ? now : signingTime && signingTime <= notAfter ? signingTime : notAfter;
  const chained = await verify(chainDate);
  if (!chained.signatureVerified) return { status: "untrusted", signer: sender };
  // Signed, by its own claim, before the certificate was valid (the chain is
  // only checked at the time above).
  if (signingTime && signingTime < certificate.notBefore.value) return { status: "untrusted", signer: sender };
  if (!allowsEmailSigning(certificate)) return { status: "untrusted", signer: sender };
  if (expired) return { status: "expired", signer: sender };
  const der = Buffer.from(certificate.toSchema(true).toBER(false));
  return {
    status: "verified",
    signer: sender,
    keySource: "certificate",
    signerKey: createHash("sha256").update(der).digest("hex")
  };
}
