import type { SearchObject } from "imapflow";

export interface ParsedSearchQuery {
  from?: string;
  to?: string;
  subject?: string;
  body?: string;
  hasAttachment?: boolean;
  unread?: boolean;
  starred?: boolean;
  after?: Date;
  before?: Date;
  text?: string;
}

export class SearchQueryError extends Error {}

// Tokens are `key:value`, `key:"quoted value"`, `"quoted text"` or a bare word.
const tokenPattern = /(?:(\w+):)?(?:"([^"]*)"|(\S+))/g;

function parseDate(value: string): Date {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  const date = match
    ? new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])))
    : null;
  if (!date || Number.isNaN(date.getTime()) ||
      date.toISOString().slice(0, 10) !== value) {
    throw new SearchQueryError(`Invalid date: ${value} (use YYYY-MM-DD)`);
  }
  return date;
}

export function parseSearchQuery(query: string): ParsedSearchQuery {
  const parsed: ParsedSearchQuery = {};
  const words: string[] = [];

  for (const match of query.matchAll(tokenPattern)) {
    const key = match[1]?.toLowerCase();
    const value = match[2] ?? match[3] ?? "";
    switch (key) {
      case "from":
        // An empty value (e.g. from:"") is no condition at all.
        if (value) parsed.from = value;
        break;
      case "to":
        // An empty value (e.g. to:"") is no condition at all.
        if (value) parsed.to = value;
        break;
      case "subject":
        // An empty value (e.g. subject:"") is no condition at all.
        if (value) parsed.subject = value;
        break;
      case "body":
        // An empty value (e.g. body:"") is no condition at all.
        if (value) parsed.body = value;
        break;
      case "has":
        if (value.toLowerCase() !== "attachment") {
          throw new SearchQueryError(`Unknown has: value: ${value} (use has:attachment)`);
        }
        parsed.hasAttachment = true;
        break;
      case "is":
        switch (value.toLowerCase()) {
          case "unread":
            parsed.unread = true;
            break;
          case "read":
            parsed.unread = false;
            break;
          case "starred":
          case "flagged":
            parsed.starred = true;
            break;
          default:
            throw new SearchQueryError(`Unknown is: value: ${value} (use unread, read or starred)`);
        }
        break;
      case "after":
        parsed.after = parseDate(value);
        break;
      case "before":
        parsed.before = parseDate(value);
        break;
      default:
        // Unknown `key:` is left as text, e.g. a URL or time like 10:30.
        words.push(key ? `${match[1]}:${value}` : value);
    }
  }

  const text = words.join(" ").trim();
  if (text) parsed.text = text;
  const { text: _text, ...conditions } = parsed;
  if (Object.keys(conditions).length === 0 && !parsed.text) {
    throw new SearchQueryError("Search query is empty");
  }
  return parsed;
}

// Plain text matches the subject, the sender OR the body; every other
// condition is ANDed. Non-ASCII text makes imapflow send CHARSET UTF-8.
export function toImapSearch(
  parsed: ParsedSearchQuery,
  options: { gmail?: boolean } = {}
): SearchObject {
  const search: SearchObject = {};
  if (parsed.from) search.from = parsed.from;
  if (parsed.to) search.to = parsed.to;
  if (parsed.subject) search.subject = parsed.subject;
  if (parsed.body) search.body = parsed.body;
  if (parsed.after) search.since = parsed.after;
  if (parsed.before) search.before = parsed.before;
  if (parsed.unread !== undefined) search.seen = !parsed.unread;
  if (parsed.starred) search.flagged = true;
  if (parsed.hasAttachment) {
    // IMAP has no attachment search. Gmail's own search knows; elsewhere a
    // multipart/mixed message is the usual sign (shortcut: misses rare
    // attachments sent as multipart/related, upgrade with BODYSTRUCTURE checks).
    if (options.gmail) {
      search.gmraw = "has:attachment";
    } else {
      search.header = { "content-type": "multipart/mixed" };
    }
  }
  if (parsed.text) {
    search.or = [{ subject: parsed.text }, { from: parsed.text }, { body: parsed.text }];
  }
  return search;
}

/** Servers that cannot search non-ASCII text answer NO [BADCHARSET]. */
export function isBadCharsetError(error: unknown): boolean {
  const record = error as { responseText?: string; message?: string; serverResponseCode?: string };
  return [record?.serverResponseCode, record?.responseText, record?.message]
    .some((value) => typeof value === "string" && /BADCHARSET/i.test(value));
}
