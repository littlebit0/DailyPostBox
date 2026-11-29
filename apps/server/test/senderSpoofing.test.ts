import assert from "node:assert/strict";
import test from "node:test";
import { spoofWarnings } from "../src/mail/senderSpoofing.js";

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
