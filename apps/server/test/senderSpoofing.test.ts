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

test("invisible characters in the name do not hide a brand", () => {
  assert.deepEqual(spoofWarnings("네\u200B이버 고객센터", "help@naver-security.example", false), ["brand_impersonation"]);
  assert.deepEqual(spoofWarnings("Pay\u200BPal Service", "x@pay.example", false), ["brand_impersonation"]);
});

test("a webmail address anyone can create does not vouch for the company", () => {
  assert.deepEqual(spoofWarnings("Microsoft 계정 보안 팀", "someone@outlook.com", false), ["brand_impersonation"]);
  assert.deepEqual(spoofWarnings("Apple 고객센터", "someone@icloud.com", false), ["brand_impersonation"]);
  assert.deepEqual(spoofWarnings("네이버 고객센터", "someone@naver.com", false), ["brand_impersonation"]);
  assert.deepEqual(spoofWarnings("카카오 고객센터", "someone@daum.net", false), ["brand_impersonation"]);
  // Company subdomains users cannot sign up on still count.
  assert.deepEqual(spoofWarnings("Kakao", "notice@info.kakao.com", false), []);
});

test("a punycode top-level domain in the name is matched whole", () => {
  assert.deepEqual(spoofWarnings("support@example.xn--p1ai", "support@example.xn--p1ai", false), []);
  assert.deepEqual(spoofWarnings("support@example.xn--p1ai", "x@evil.example", false), ["display_name_address"]);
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

test("arrival times survive a reload from the data file", async () => {
  const { mkdtemp } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const { LocalFileAccountRepository } = await import("../src/workers/LocalFileAccountRepository.js");
  const file = join(await mkdtemp(join(tmpdir(), "dpb-arrived-")), "state.json");
  const now = new Date();
  const first = new LocalFileAccountRepository(file);
  await first.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "u@example.test",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x", createdAt: now, updatedAt: now
  } as never);
  await first.saveIncomingMessage({
    accountId: "a1", providerMessageId: "1", mailbox: "INBOX", from: "s@example.test", subject: "s",
    receivedAt: new Date(1000), arrivedAt: new Date(2000), hasAttachments: false
  });
  const reloaded = await new LocalFileAccountRepository(file).listInbox("demo-user");
  assert.ok(reloaded[0].arrivedAt instanceof Date);
  assert.equal(reloaded[0].arrivedAt?.getTime(), 2000);
  assert.equal(hasEarlierMail(reloaded[0], reloaded), false);
});
