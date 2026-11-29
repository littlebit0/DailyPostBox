import assert from "node:assert/strict";
import test from "node:test";
import { hasEarlierMail, spoofWarnings } from "../src/mail/senderSpoofing.js";

test("a display name showing another address is flagged", () => {
  assert.deepEqual(spoofWarnings("support@bank.example", "x9@random.example", true), ["display_name_address"]);
  assert.deepEqual(spoofWarnings("Kim <me@example.com>", "me@example.com", false), []);
  assert.deepEqual(spoofWarnings("ME@Example.com", "me@example.com", false), []);
});

test("a first-time sender naming a brand from another domain is flagged", () => {
  assert.deepEqual(spoofWarnings("네이버 고객센터", "help@naver-security.example", false), ["brand_impersonation"]);
  assert.deepEqual(spoofWarnings("PayPal Service", "service@paypal.com", false), []);
  assert.deepEqual(spoofWarnings("Naver", "noreply@mail.naver.com", false), []);
  // Seen before: likely a newsletter that mentions the brand.
  assert.deepEqual(spoofWarnings("네이버 소식 모음", "news@blog.example", true), []);
  assert.deepEqual(spoofWarnings(undefined, "a@b.example", false), []);
});

test("only earlier mail from the address makes a sender known", () => {
  const mail = (from: string, at: number) => ({ accountId: "a1", from, receivedAt: new Date(at) });
  const first = mail("help@naver-security.example", 1000);
  const second = mail("help@naver-security.example", 2000);
  // Two new look-alikes do not vouch for each other; a later one does not clear the first.
  assert.equal(hasEarlierMail(first, [first, second]), false);
  assert.equal(hasEarlierMail(second, [first, second]), true);
  assert.equal(hasEarlierMail(second, [mail("other@example.com", 1000), second]), false);
  assert.equal(hasEarlierMail(second, [{ ...first, accountId: "a2" }, second]), false);
});

test("a backdated Date header does not make a later mail count as earlier", () => {
  const first = { accountId: "a1", from: "help@naver-security.example", receivedAt: new Date(2000), arrivedAt: new Date(2000) };
  // Arrived later, but claims an older Date.
  const later = { accountId: "a1", from: "help@naver-security.example", receivedAt: new Date(1000), arrivedAt: new Date(3000) };
  assert.equal(hasEarlierMail(first, [first, later]), false);
  assert.equal(hasEarlierMail(later, [first, later]), true);
});
