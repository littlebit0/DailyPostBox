import assert from "node:assert/strict";
import test from "node:test";
import {
  SearchQueryError,
  isBadCharsetError,
  parseSearchQuery,
  toImapSearch
} from "../src/mail/searchQuery.js";

test("plain text searches subject, sender or body", () => {
  assert.deepEqual(toImapSearch(parseSearchQuery("invoice march")), {
    or: [{ subject: "invoice march" }, { from: "invoice march" }, { body: "invoice march" }]
  });
});

test("body, to, unread, starred and attachment operators", () => {
  const parsed = parseSearchQuery('to:me@example.com body:"회의 자료" is:unread is:starred has:attachment');
  assert.deepEqual(parsed, {
    to: "me@example.com",
    body: "회의 자료",
    unread: true,
    starred: true,
    hasAttachment: true
  });
  assert.deepEqual(toImapSearch(parsed), {
    to: "me@example.com",
    body: "회의 자료",
    seen: false,
    flagged: true,
    header: { "content-type": "multipart/mixed" }
  });
  // Gmail's own search finds attachments that IMAP cannot.
  assert.equal(toImapSearch(parsed, { gmail: true }).gmraw, "has:attachment");
  assert.equal(toImapSearch(parseSearchQuery("is:read")).seen, true);
});

test("rejects unknown is: and has: values", () => {
  assert.throws(() => parseSearchQuery("is:important"), SearchQueryError);
  assert.throws(() => parseSearchQuery("has:image"), SearchQueryError);
});

test("recognizes BADCHARSET answers", () => {
  assert.equal(isBadCharsetError({ serverResponseCode: "BADCHARSET" }), true);
  assert.equal(isBadCharsetError(new Error("NO [BADCHARSET (US-ASCII)] charset")), true);
  assert.equal(isBadCharsetError(new Error("timeout")), false);
});

test("parses operators with quotes and combines them", () => {
  const search = toImapSearch(
    parseSearchQuery('from:alice@example.com subject:"주간 보고" after:2026-01-02 before:2026-02-01')
  );
  assert.equal(search.from, "alice@example.com");
  assert.equal(search.subject, "주간 보고");
  assert.equal((search.since as Date).toISOString(), "2026-01-02T00:00:00.000Z");
  assert.equal((search.before as Date).toISOString(), "2026-02-01T00:00:00.000Z");
  assert.equal(search.or, undefined);
});

test("keeps unknown operators as text and mixes them with operators", () => {
  assert.deepEqual(parseSearchQuery("from:bob 10:30 lunch"), {
    from: "bob",
    text: "10:30 lunch"
  });
});

test("rejects empty queries and invalid dates", () => {
  assert.throws(() => parseSearchQuery("   "), SearchQueryError);
  assert.throws(() => parseSearchQuery('subject:""'), SearchQueryError);
  assert.throws(() => parseSearchQuery('from:"" to:""'), SearchQueryError);
  // is:read is a real condition even though its value is false.
  assert.deepEqual(parseSearchQuery("is:read"), { unread: false });
  assert.throws(() => parseSearchQuery("before:2026-02-31"), SearchQueryError);
  assert.throws(() => parseSearchQuery("after:yesterday"), SearchQueryError);
});
