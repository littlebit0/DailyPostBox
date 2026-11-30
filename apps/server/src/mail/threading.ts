import { createHash } from "node:crypto";
import type { IncomingMessageSummary } from "../domain/types.js";

// Gmail thread id wins; otherwise the first Reference (the conversation root),
// then In-Reply-To, then the message's own id. Subject is never used so that
// unrelated mail with the same subject is not merged.
export function computeThreadId(
  message: Pick<
    IncomingMessageSummary,
    "gmailThreadId" | "messageId" | "inReplyTo" | "references"
  >
): string | undefined {
  if (message.gmailThreadId) return `gm:${message.gmailThreadId}`;
  const root = message.references?.[0] ?? message.inReplyTo ?? message.messageId;
  return root ? midThreadId(root) : undefined;
}

// Hashed so the id stays short enough for a URL path segment (Fastify limits
// params to 100 chars) whatever the Message-ID length.
function midThreadId(root: string): string {
  return `mid:${createHash("sha256").update(root).digest("hex").slice(0, 32)}`;
}

type Linked = Pick<IncomingMessageSummary, "messageId" | "inReplyTo" | "references">;

// Without References, follows In-Reply-To through the supplied messages to the
// chain's root so A <- B <- C land in one thread. `memo` caches the root per
// Message-ID (path compression), so resolving every message is O(n) overall.
function resolveRoot(
  message: Linked,
  byId: Map<string, Linked>,
  memo: Map<string, string | undefined>
): string | undefined {
  const ownRoot = (m: Linked) => m.references?.[0] ?? m.inReplyTo ?? m.messageId;
  const path: string[] = [];
  const seen = new Set<string>();
  let current = message;
  let root = ownRoot(current);
  while (true) {
    if (current.messageId) {
      if (memo.has(current.messageId)) { root = memo.get(current.messageId); break; }
      path.push(current.messageId);
    }
    if (current.references?.length || !current.inReplyTo || seen.has(current.inReplyTo)) {
      root = ownRoot(current);
      break;
    }
    seen.add(current.inReplyTo);
    const parent = byId.get(current.inReplyTo);
    if (!parent) { root = ownRoot(current); break; }
    current = parent;
  }
  for (const id of path) memo.set(id, root);
  return root;
}

// Bounds on untrusted header input: raw bytes parsed, one id's length (RFC 5322
// line limit) and ids kept. Threading needs only the root (first) and the
// nearest ancestors (last), so the middle of a huge chain is dropped.
export const MAX_HEADER_BYTES = 16 * 1024;
export const MAX_MESSAGE_ID_LENGTH = 998;
export const MAX_REFERENCES = 20;

export function parseMessageIds(value: string | undefined): string[] {
  const ids =
    value?.slice(0, MAX_HEADER_BYTES).match(/<[^<>\s]{1,996}>/g) ?? [];
  return ids.length > MAX_REFERENCES
    ? [ids[0]!, ...ids.slice(ids.length - (MAX_REFERENCES - 1))]
    : ids;
}

// Single Message-ID / In-Reply-To value; over-long ones are dropped.
export function boundMessageId(value: string | undefined): string | undefined {
  return value && value.length <= MAX_MESSAGE_ID_LENGTH ? value : undefined;
}

// Adds threadId and a per-thread message count to each summary.
export function withThreadInfo<T extends IncomingMessageSummary>(
  messages: T[]
): Array<T & { threadId?: string; threadCount: number }> {
  const byId = new Map<string, IncomingMessageSummary>();
  for (const message of messages) {
    if (message.messageId) byId.set(message.messageId, message);
  }
  const memo = new Map<string, string | undefined>();
  const withIds = messages.map((message) => {
    let threadId = computeThreadId(message);
    if (!message.gmailThreadId) {
      const root = resolveRoot(message, byId, memo);
      threadId = root ? midThreadId(root) : undefined;
    }
    return { ...message, threadId };
  });
  const counts = new Map<string, number>();
  // Screening mail stays out of normal conversations, so their count skips it;
  // a screening row (shown in the screening tab) counts the whole thread.
  const settledCounts = new Map<string, number>();
  for (const { threadId, screening } of withIds) {
    if (!threadId) continue;
    counts.set(threadId, (counts.get(threadId) ?? 0) + 1);
    if (!screening) settledCounts.set(threadId, (settledCounts.get(threadId) ?? 0) + 1);
  }
  return withIds.map((message) => ({
    ...message,
    threadCount: !message.threadId ? 1
      : message.screening ? counts.get(message.threadId)!
      : settledCounts.get(message.threadId)!
  }));
}
